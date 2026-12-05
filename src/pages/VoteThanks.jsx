import { useEffect, useState } from 'react'
import { Link, Navigate, useLocation, useNavigate } from 'react-router-dom'
import { supabase } from '../lib/supabase'
import { requestVoterAccess, votingMessage } from '../lib/voterFlow'
import VotingLayout, { VoteIcon } from '../components/VotingLayout'

export default function VoteThanks() {
  const state = useLocation().state
  const navigate = useNavigate()
  const [message, setMessage] = useState('')
  useEffect(() => {
    const token = sessionStorage.getItem('voting_token')
    if (!token) return
    let active = true
    async function resume() {
      try {
        const { data, error, position } = await requestVoterAccess(position => {
          if (!active) return { data: null }
          return supabase.rpc('voting_resume_tie', {
            p_token: token, p_latitude: position.lat, p_longitude: position.lng,
          })
        })
        if (error) throw error
        if (!active || !data) return
        if (data.state === 'ready' && data.token) {
          sessionStorage.setItem('voting_token', data.token)
          navigate('/vote', { replace: true, state: { ballot: data } })
        } else if (['location_denied', 'not_enabled', 'session_expired'].includes(data.state)) {
          setMessage(votingMessage(data, position))
        }
      } catch {
        if (active) setMessage('No se pudo verificar el desempate. Actualiza la página para intentar de nuevo.')
      }
    }
    resume()
    return () => { active = false }
  }, [navigate])
  let receipt = state
  if (!receipt?.recorded) { try { receipt = JSON.parse(sessionStorage.getItem('voting_receipt')) } catch {} }
  if (!receipt?.recorded) return <Navigate to="/" replace/>
  const kind = { official: 'Oficial', practice: 'Simulacro', tie: 'Desempate' }[receipt.kind] || 'esta ronda'
  return <VotingLayout year={receipt.year}>
    <div className="receipt-icon"><VoteIcon/></div>
    <h1 className="receipt-title">¡Gracias por tu voto!</h1><p>Tu participación quedó registrada.</p>
    <hr className="receipt-rule"/>
    <div className="receipt-box"><strong>Ya votaste en {kind}{receipt.year ? ` ${receipt.year}` : ''}.</strong><p>No puedes votar nuevamente<br/>en esta votación.</p></div>
    <p>Si se anuncia un desempate, actualiza esta página.</p>
    {message && <p role="status">{message}</p>}
    <Link className="receipt-finish" to="/">Volver al inicio</Link>
  </VotingLayout>
}
